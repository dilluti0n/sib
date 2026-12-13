// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

import { spawn } from "node:child_process";
import { copyToClipboard, keyHint, TreeSelectorComponent,
	type ExtensionAPI, type ExtensionCommandContext, type ExtensionContext, type SessionEntry, type SessionTreeNode,
} from "@earendil-works/pi-coding-agent";
import { matchesKey, truncateToWidth } from "@earendil-works/pi-tui";

function sib(args: string[], input = ""): Promise<string> {
	return new Promise((resolve, reject) => {
		// Don't forward terminal Ctrl+C or the agent's abort signal to Git.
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

function* items(entries: SessionEntry[]) {
	for (const entry of entries) {
		if (entry.type !== "message") continue;
		const m = entry.message;
		if (m.role === "user" || m.role === "toolResult") {
			const content = typeof m.content === "string" ? m.content :
				m.content.map(c => c.type === "text" ? c.text : "[image omitted]").join("\n");
			if (m.role === "user") yield { type: "message", role: m.role, content };
			else yield { type: "function_call_output", call_id: callId(m.toolCallId), content,
				...(m.isError && { "pi:error": "true" }) };
		} else if (m.role === "assistant") {
			const model = m.responseModel ?? m.model;
			for (const c of m.content) {
				if (c.type === "text")
					yield { type: "message", role: m.role, content: c.text, "sib:model": model };
				if (c.type === "toolCall")
					yield { type: "function_call", call_id: callId(c.id), name: c.name,
						content: JSON.stringify(c.arguments), "sib:model": model };
			}
		}
	}
}

// Pi joins OpenAI's call_id and item id as call_x|fc_y. Keep only the
// call_id, as sib ask does; Anthropic refuses ids with |.
function callId(id: string): string {
	return id.split("|")[0];
}

type LogRow = { hash: string; parent: string | null; names: string[]; head: boolean; summary: string };

// Display only. Sib hashes are not Pi entry IDs and must not reach navigateTree.
function forest(rows: LogRow[], current?: string) {
	const roots: SessionTreeNode[] = [];
	const nodes = new Map<string, SessionTreeNode>();
	const rootOf = new Map<string, SessionTreeNode>();
	let leaf: string | null = null;
	for (const { hash, parent, names, head, summary } of rows) {
		const labels = [];
		if (head) labels.push("HEAD");
		if (hash === current) labels.push("*"); // Git ref names cannot contain '*'.
		labels.push(...names);
		if (hash === current || (head && !leaf)) leaf = hash;
		const text = summary.replace(/[\x00-\x1f\x7f-\x9f]/g, " ");
		const shortHash = hash.slice(0, 10);
		const base = { id: hash, parentId: parent, timestamp: "" };
		const node: SessionTreeNode = {
			entry: text.startsWith("message: user: ")
				? { ...base, type: "message", message: { role: "user", timestamp: 0,
					content: `[${shortHash}] ${text.slice("message: user: ".length)}` } }
				: { ...base, type: "custom_message", customType: shortHash,
					content: text.replace(/^message: /, ""), display: true },
			label: labels.join(", ") || undefined,
			children: [],
		};
		nodes.set(hash, node);
		// log emits parents first; a range can omit the parent of its root.
		const ancestor = parent ? nodes.get(parent) : undefined;
		(ancestor?.children ?? roots).push(node);
		rootOf.set(hash, (parent && rootOf.get(parent)) || node);
	}
	return { roots, leaf, rootOf, nodes };
}

type Trace = Record<string, string>;

// Pi replaces the extension on checkout. Only tips outlive the active chain.
const key = Symbol.for("sib.pi.session");
type SibSession = {
	tips: Set<string>;
	head?: { entry: string; hash: string }; // Last synced Pi entry and SHEAD
};
const runtime = globalThis as typeof globalThis & { [key]?: SibSession };
const session: SibSession = runtime[key] ??= { tips: new Set<string>() };

// A checkout is a projection, not an inverse serializer. Keep the original
// hashes even for traces that Pi cannot represent (e.g. provider metadata).
async function checkout(ctx: ExtensionCommandContext, hash: string) {
	await ctx.waitForIdle();
	const output = await sib(["rev-jsonl", hash]);
	const traces: Trace[] = output.split("\n").map(line => JSON.parse(line));

	await ctx.newSession({
		async setup(sm) {
			for (const t of traces) {
				const type = t.type ?? "message";
				let content = t.content ?? "";
				if (type === "message" && t.role === "user") {
					sm.appendMessage({ role: "user", content, timestamp: 0 });
				} else {
					// A selected prefix can end halfway through a tool exchange.
					// Render recorded actions as history, never as pending calls
					// or as privileged instructions from another session.
					if (type === "function_call") content = `[tool ${t.name}] ${content}`;
					else if (type === "function_call_output") content = `[tool ${t["pi:error"] ? "error" : "result"}] ${content}`;
					else if (type === "reasoning") content = `[summary] ${t.summary ?? ""}`;
					else if (type !== "message" || t.role !== "assistant") content = `[${t.role ?? type}] ${content}`;
					sm.appendMessage({
						role: "assistant", content: [{ type: "text", text: content }],
						api: "sib", provider: "sib", model: t["sib:model"] ?? "sib", timestamp: 0, stopReason: "stop",
						usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
							cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
					});
				}
			}
			session.head = { entry: sm.getLeafId()!, hash };
			session.tips.add(hash);
		},
	});
}

async function browse(ctx: ExtensionCommandContext, args: string, current?: string) {
	if (ctx.mode !== "tui") throw new Error("The Sib tree requires interactive mode");
	if (args.startsWith("-")) throw new Error("usage: /sib [<range>]");
	const explicitRange = args;
	const range = explicitRange ? [args] : ["--all", ...session.tips];
	const output = await sib(["log", "--jsonl", "--oneline", ...range]);
	if (!output) return ctx.ui.notify("No Sib history in this range", "info");
	// Filter in Pi, not Git: retain the edges through unnamed nodes.
	const { roots, leaf, rootOf, nodes } = forest(output.split("\n").map(line => JSON.parse(line)), current);
	type Pick = { hash: string; save: boolean };
	const pick = await ctx.ui.custom<Pick | undefined>((tui, theme, _keys, done) => {
		// Keep one snapshot. Tab changes the visible roots, not the active Pi chain or Git refs.
		let focus = !args && current ? nodes.get(current) : undefined;
		function makeList(selected?: string) {
			const root = focus && rootOf.get(focus.entry.id);
			const active = leaf && (!root || rootOf.get(leaf) === root) ? leaf : null;
			const selector = new TreeSelectorComponent(root ? [root] : roots, active, tui.terminal.rows,
				hash => done({ hash, save: false }), () => done(undefined), undefined, selected);
			const list = selector.getTreeList();
			list.onLabelEdit = hash => done({ hash, save: true });
			list.onCopy = () => {
				const hash = list.getSelectedNode()?.entry.id;
				if (hash) void copyToClipboard(hash).catch(e => ctx.ui.notify(String(e), "error"));
			};
			return list;
		}
		let list = makeList(leaf ?? undefined);
		return {
			// Let TreeList handle PageUp/PageDown instead of scrolling the transcript.
			capturesViewportInput: true,
			render(width) {
				const label = focus?.label ?? focus?.entry.id.slice(0, 10);
				const scope = explicitRange ? "[range]" : focus ? `[focused (${label})] Tab:all` : "[all] Tab:focus";
				const title = theme.fg("accent", "Sib tree") + ` ${scope}  /` + list.getSearchQuery();
				const hints = [keyHint("tui.select.confirm", "load"), keyHint("app.tree.editLabel", "save as"),
					keyHint("app.tree.filter.labeledOnly", "refs"), keyHint("app.message.copy", "copy hash"),
					keyHint("tui.select.cancel", "close")].join("  ");
				return [truncateToWidth(title, width), ...list.render(width), truncateToWidth(hints, width)];
			},
			invalidate() { list.invalidate(); },
			handleInput(data) {
				if (!explicitRange && matchesKey(data, "tab")) {
					const selected = list.getSelectedNode()?.entry.id;
					if (!focus && !selected) return;
					focus = focus || !selected ? undefined : nodes.get(selected);
					list = makeList(selected);
				} else {
					list.handleInput(data);
				}
				tui.requestRender();
			},
		};
	});
	if (!pick) return;
	if (!pick.save) return checkout(ctx, pick.hash);
	const name = (await ctx.ui.input(`Save ${pick.hash.slice(0, 10)} as`))?.trim();
	if (!name) return;
	await sib(["save", "--", name, pick.hash]);
	ctx.ui.notify(`Saved ${pick.hash.slice(0, 10)} as ${name}`, "info");
}

export default function (pi: ExtensionAPI) {
	let queue = Promise.resolve();

	async function prepare(branch: SessionEntry[]) {
		const head = session.head;
		const i = head ? branch.findLastIndex(e => e.id === head.entry) : -1;
		if (head && i < 0) throw new Error("Pi branch changed; select a chain in /sib");
		const base = head?.hash;
		const suffix = Array.from(items(branch.slice(i + 1)), x => JSON.stringify(x));
		if (!suffix.length) return;
		const parent = base ? ["-p", base] : [];
		const hash = await sib(["chain-jsonl", ...parent], suffix.join("\n") + "\n");
		// Only an extension supersedes a tip. Switching paths leaves siblings intact.
		if (base) session.tips.delete(base);
		session.tips.add(hash);
		session.head = { entry: branch.at(-1)!.id, hash };
	}

	function sync(ctx: ExtensionContext) {
		const sm = ctx.sessionManager;
		if (!sm.getSessionFile()) return; // Respect --no-session.
		const branch = sm.getBranch();
		queue = queue.then(() => prepare(branch)).catch(error => {
			const msg = `sib: ${error.message}`;
			if (ctx.hasUI) ctx.ui.notify(msg, "error");
			else console.error(msg);
		});
	}

	pi.on("turn_end", (_, ctx) => sync(ctx));
	pi.on("agent_settled", (_, ctx) => sync(ctx));
	pi.on("session_shutdown", async event => {
		await queue;
		if (event.reason !== "reload") delete session.head;
	});

	pi.registerCommand("sib", {
		description: "Browse the Sib tree: /sib [<range>]",
		async handler(args, ctx) {
			try {
				await queue;
				await browse(ctx, args.trim(), session.head?.hash);
			} catch (error) {
				ctx.ui.notify(`sib: ${error}`, "error");
			}
		},
	});
}
