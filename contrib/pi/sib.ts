// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only
//
// pi as a sib frontend. Every turn commits what the model saw on the
// current branch into the sib store and moves HEAD there, like sib ask;
// nothing is named until you ask:
//
//   /sib                      show the current chain
//   /sib save <name>          name it; this session then moves <name>
//   /sib switch <chain-ish>   continue a sib chain in a new pi session
//   /sib switch -f <name>     same, and move <name> as it goes
//   /sib rewind               go back before an earlier prompt, to edit
//                             and resend it (like /tree, prompts only)
//
//   pi --sib <chain-ish>      start on a sib chain; a name (or HEAD
//                             following one) is followed
//
// Browse with the sib CLI (sib log, sib save -l). Install:
//
//   ln -s "$PWD/contrib/pi/sib.ts" ~/.pi/agent/extensions/sib.ts
//
// Needs sib on PATH and an initialized store ($SIB_DIR, ~/.sib).

import { spawn } from "node:child_process";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { buildSessionContext, convertToLlm } from "@earendil-works/pi-coding-agent";

type Item = Record<string, string>;

// A message or block loaded from a chain keeps its item (ITEM) and what
// it mapped back to then (WAS). While it still maps to that, toItems
// gives the item back as is: keys pi has no place for, raw tool
// arguments, an item without a type all survive, so a loaded chain
// continues on the same commits.
const ITEM = "sib:item";
const WAS = "sib:was";
// system/developer items have no pi role; they load as this custom
// message, which the model sees as a user message
const SYS = "sib-system";

function keep(src: any, it: Item, raw: boolean): Item {
	if (raw || !src?.[ITEM] || src[WAS] !== JSON.stringify(it)) return it;
	return src[ITEM];
}

function textOf(content: unknown): string {
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content
		.filter((c) => c?.type === "text")
		.map((c) => c.text)
		.join("\n\n");
}

// One pi LLM message -> sib items (Documentation/KeyFormat.rst).
// Images are dropped: sib has no key for them yet.
export function toItems(m: any, raw = false): Item[] {
	switch (m.role) {
		case "user":
			return [keep(m, { type: "message", role: "user", content: textOf(m.content) }, raw)];
		case "toolResult":
			return [keep(m, { type: "function_call_output", call_id: m.toolCallId, content: textOf(m.content) }, raw)];
		case "assistant": {
			const model: string = m.responseModel ?? m.model;
			const items: Item[] = [];
			for (const c of m.content ?? []) {
				let it: Item;
				if (c.type === "text") {
					it = { type: "message", role: "assistant", content: c.text };
				} else if (c.type === "toolCall") {
					it = { type: "function_call", call_id: c.id, name: c.name, content: JSON.stringify(c.arguments) };
				} else if (c.type === "thinking") {
					// OpenAI: the signature is the whole Responses reasoning
					// item. Others keep the summary only.
					let sig: any = null;
					try {
						sig = JSON.parse(c.thinkingSignature ?? "");
					} catch {}
					it = { type: "reasoning", summary: c.thinking ?? "" };
					if (typeof sig?.encrypted_content === "string") it.encrypted_content = sig.encrypted_content;
				} else {
					continue;
				}
				if (model) it["sib:model"] = model;
				items.push(keep(c, it, raw));
			}
			return items;
		}
		default:
			// system: pi replays its prompt each request; not part of a chain
			return [];
	}
}

// sib items -> pi messages, the inverse of toItems. Assistant-side items
// up to the next user message or call output form one response. Its
// thinking is replayed only when the current model wrote it; pi drops
// thinking from any other model.
export function toMessages(items: Item[], cur: { provider: string; api: string; id: string } | undefined) {
	const msgs: any[] = [];
	const names = new Map<string, string>();
	let asst: any = null;
	const push = (m: any) => {
		const back = m.role === "custom" ? [] : toItems(m, true);
		if (m.role === "assistant") back.forEach((it, i) => (m.content[i][WAS] = JSON.stringify(it)));
		else if (back.length) m[WAS] = JSON.stringify(back[0]);
		msgs.push(m);
	};
	const flush = () => {
		if (asst) push(asst);
		asst = null;
	};
	let skipped = 0;

	for (const it of items) {
		const type = it.type ?? "message";
		if (type === "message" && it.role === "user") {
			flush();
			push({ role: "user", content: it.content ?? "", timestamp: 0, [ITEM]: it });
		} else if (type === "function_call_output") {
			flush();
			push({
				role: "toolResult",
				toolCallId: it.call_id,
				toolName: names.get(it.call_id) ?? "",
				content: [{ type: "text", text: it.content ?? "" }],
				isError: false,
				timestamp: 0,
				[ITEM]: it,
			});
		} else if (type === "message" && it.role === "assistant") {
			asst ??= newAssistant(it, cur);
			asst.content.push({ type: "text", text: it.content ?? "", [ITEM]: it });
		} else if (type === "function_call") {
			asst ??= newAssistant(it, cur);
			names.set(it.call_id, it.name);
			let args: unknown = {};
			try {
				args = JSON.parse(it.content ?? "{}");
			} catch {}
			asst.content.push({ type: "toolCall", id: it.call_id, name: it.name, arguments: args, [ITEM]: it });
		} else if (type === "reasoning") {
			asst ??= newAssistant(it, cur);
			const sig = it.encrypted_content
				? JSON.stringify({
						type: "reasoning",
						...(it.id ? { id: it.id } : {}),
						summary: it.summary ? [{ type: "summary_text", text: it.summary }] : [],
						encrypted_content: it.encrypted_content,
					})
				: undefined;
			asst.content.push({ type: "thinking", thinking: it.summary ?? it.content ?? "", thinkingSignature: sig, [ITEM]: it });
		} else if (type === "message") {
			flush();
			push({ role: "custom", customType: SYS, content: it.content ?? "", display: true, details: { item: it }, timestamp: 0 });
		} else {
			skipped++;
		}
	}
	flush();
	return { msgs, skipped };
}

function newAssistant(it: Item, cur: { provider: string; api: string; id: string } | undefined) {
	const model = it["sib:model"] ?? "";
	const same = cur && cur.id === model;
	return {
		role: "assistant",
		content: [] as any[],
		api: same ? cur.api : "sib",
		provider: same ? cur.provider : "sib",
		model,
		usage: {
			input: 0,
			output: 0,
			cacheRead: 0,
			cacheWrite: 0,
			totalTokens: 0,
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
		},
		stopReason: "stop",
		timestamp: 0,
	};
}

// Items compare as JSON with sorted keys, the order sib rev-jsonl gives
// (a trace is a git tree, sorted by key)
function canon(it: Item): string {
	return JSON.stringify(Object.fromEntries(Object.entries(it).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))));
}

export function branchItems(entries: any[], leafId: string): string[] {
	const { messages } = buildSessionContext(entries, leafId);
	return messages
		.flatMap((m: any) =>
			m.role === "custom" && m.customType === SYS && m.content === m.details?.item?.content
				? [m.details.item]
				: convertToLlm([m]).flatMap((x) => toItems(x)),
		)
		.map(canon);
}

function sib(args: string[], input?: string): Promise<string> {
	return new Promise((resolve, reject) => {
		const p = spawn("sib", args, { stdio: ["pipe", "pipe", "pipe"] });
		let out = "";
		let err = "";
		// Decode across chunks: a character split between two would break
		p.stdout.setEncoding("utf8");
		p.stderr.setEncoding("utf8");
		p.stdout.on("data", (d) => (out += d));
		p.stderr.on("data", (d) => (err += d));
		p.on("error", reject);
		p.on("close", (code) =>
			code === 0 ? resolve(out.trim()) : reject(new Error(`sib ${args[0]}: ${err.trim() || `exit ${code}`}`)),
		);
		p.stdin.end(input ?? "");
	});
}

const FOLLOW = "sib-follow"; // custom entry: { name: string | null }

export default function (pi: ExtensionAPI) {
	// The last chain written, item by item. Turns and /tree branches
	// mostly share a prefix with it, and chaining is slow (a few
	// processes per key), so only the rest is chained.
	let cache: { items: string[]; commits: string[] } = { items: [], commits: [] };
	let queue: Promise<void> = Promise.resolve();
	let head: string | null = null; // chain of the current branch
	let follow: string | null = null; // name this session moves
	let warned = false;

	async function chain(items: string[]): Promise<string> {
		let n = 0;
		while (n < items.length && n < cache.items.length && items[n] === cache.items[n]) n++;
		if (n === items.length) return cache.commits[n - 1];

		const rest = items.slice(n);
		const parent = n > 0 ? ["-p", cache.commits[n - 1]] : [];
		const tip = await sib(["chain-jsonl", ...parent], `${rest.join("\n")}\n`);
		const added = (await sib(["git", "rev-list", `--max-count=${rest.length}`, tip])).split("\n").reverse();
		cache = { items, commits: [...cache.commits.slice(0, n), ...added] };
		return tip;
	}

	// Take a chain already in the store as the cache, so opening a session
	// (or /sib switch, pi --sib) chains only what the chain lacks: two
	// sib calls instead of a few per key of every item
	async function seed(commit: string) {
		const items = (await sib(["rev-jsonl", commit])).split("\n").filter(Boolean);
		const commits = (await sib(["git", "rev-list", "--reverse", commit])).split("\n");
		if (items.length === commits.length) cache = { items: items.map((l) => canon(JSON.parse(l))), commits };
	}

	function run(ctx: ExtensionContext, job: () => Promise<void>): Promise<void> {
		queue = queue.then(job).catch((e) => {
			if (warned) return;
			warned = true;
			ctx.ui.notify(`sib: ${e.message}`, "error");
		});
		return queue;
	}

	// HEAD and a followed name move only when a turn adds to the chain;
	// moving around the tree (/tree, rewind) or opening the session does
	// not drag them back
	function save(ctx: ExtensionContext, turn = true) {
		const sm = ctx.sessionManager;
		const leaf = sm.getLeafId();
		if (!sm.getSessionFile()) return; // --no-session
		const items = leaf ? branchItems(sm.getEntries(), leaf) : [];
		if (items.length === 0) {
			run(ctx, async () => void (head = null)); // back at the start
			return;
		}
		const user = items.map((i) => JSON.parse(i) as Item).findLast((i) => i.role === "user");
		const title = (user?.content ?? "").replace(/\s+/g, " ").trim().slice(0, 72);
		const name = follow;

		run(ctx, async () => {
			head = await chain(items);
			if (turn) await point(head, name, `pi: ${title}`);
		});
	}

	// Move HEAD to commit, through name when this session follows one
	// (as after sib switch -f), detached otherwise (as sib ask -n)
	async function point(commit: string, name: string | null, msg: string) {
		if (!name) {
			await sib(["update-ref", "-m", msg, "--no-deref", "HEAD", commit]);
			return;
		}
		await sib(["update-ref", "-m", msg, `refs/conv/${name}`, commit]);
		await sib(["symbolic-ref", "-m", msg, "HEAD", `refs/conv/${name}`]);
	}

	function setFollow(name: string | null) {
		follow = name;
		pi.appendEntry(FOLLOW, { name });
	}

	pi.on("turn_end", (_e, ctx) => save(ctx));
	pi.on("agent_settled", (_e, ctx) => save(ctx));
	pi.on("session_tree", (_e, ctx) => save(ctx, false));

	pi.registerFlag("sib", { description: "Start on a sib chain; a name is followed", type: "string" });

	pi.on("session_start", async (e, ctx) => {
		for (const x of ctx.sessionManager.getEntries() as any[])
			if (x.type === "custom" && x.customType === FOLLOW) follow = x.data?.name ?? null;
		// Most often the session is where HEAD or its name was left
		const from = follow ? `refs/conv/${follow}` : "HEAD";
		run(ctx, () => seed(from).catch(() => {}));
		save(ctx, false);

		const target = pi.getFlag("sib");
		if (e.reason !== "startup" || typeof target !== "string" || !target) return;
		if (ctx.sessionManager.getEntries().some((x: any) => x.type === "message"))
			return ctx.ui.notify("sib: --sib needs a new session", "error");
		// Only a command context can replace the session: run /sib switch
		const name = await followed(target);
		void pi.sendUserMessage(`/sib switch ${name ? `-f ${name}` : target}`, { expandPromptTemplates: true });
	});

	// The name target is, or HEAD follows; null for anything else
	async function followed(target: string): Promise<string | null> {
		const ref =
			target === "HEAD" || target === "@"
				? await sib(["symbolic-ref", "-q", "HEAD"]).catch(() => "")
				: await sib(["rev-parse", "--ref", target]).catch(() => "");
		if (!ref.startsWith("refs/conv/")) return null;
		const exists = await sib(["show-ref", ref]).then(
			() => true,
			() => false,
		);
		return exists ? ref.slice("refs/conv/".length) : null;
	}

	pi.on("session_shutdown", async (e) => {
		await queue;
		// pi has stopped the TUI by now and prints its resume hint next
		if (e.reason !== "quit" || !head) return;
		const at = follow ?? (await sib(["git", "rev-parse", "--short", head]).catch(() => head));
		process.stdout.write(`\x1b[2mTo resume from sib:\x1b[0m\npi --sib ${at}\n`);
	});

	async function names(): Promise<string[]> {
		const out = await sib(["save", "-l"]).catch(() => "");
		return out
			.split("\n")
			.map((l) => l.replace(/^\*?\s*/, ""))
			.filter(Boolean);
	}

	pi.registerCommand("sib", {
		description: "sib: save, switch <chain>, rewind",
		// pi does not ask again after a completion is applied, and Tab
		// after a space completes paths, so offer whole argument lines:
		// one pick gives "switch <name>", not "switch " and a dead end
		getArgumentCompletions: async (prefix) => {
			const p = prefix.replace(/\s+/g, " ").trimStart();
			const ns = await names();
			const items = [
				{ value: "save ", label: "save", description: "<name>: name this chain; this session moves it" },
				{ value: "rewind", label: "rewind", description: "go back before an earlier prompt" },
				...ns.map((n) => ({ value: `switch ${n}`, label: `switch ${n}` })),
				...(p.startsWith("switch -")
					? ns.map((n) => ({ value: `switch -f ${n}`, label: `switch -f ${n}`, description: "and move it" }))
					: []),
			].filter((i) => i.value.startsWith(p));
			return items.length ? items : null;
		},
		handler: async (args, ctx) => {
			const argv = args.trim().split(/\s+/).filter(Boolean);
			const notify = (m: string, l: "info" | "error" = "info") => ctx.ui.notify(m, l);
			await queue;

			if (argv.length === 0) {
				if (!head) return notify("no chain yet");
				const short = await sib(["git", "rev-parse", "--short", head]);
				return notify(follow ? `${short} (${follow})` : `${short} (unnamed: /sib save <name>)`);
			}

			const [cmd, ...rest] = argv;
			try {
				if (cmd === "save" && rest.length === 1) {
					if (!head) return notify("no chain yet", "error");
					await sib(["save", rest[0], head]);
					await point(head, rest[0], `pi: save ${rest[0]}`);
					setFollow(rest[0]);
					return notify(`saved as ${rest[0]}`);
				}

				if (cmd === "rewind" && rest.length === 0) {
					// Prompts on the current branch, newest first
					const prompts = ctx.sessionManager
						.getBranch()
						.filter((e: any) => e.type === "message" && e.message.role === "user");
					if (prompts.length === 0) return notify("nothing to rewind", "error");
					const options = prompts
						.map((e: any, i) => {
							const text = typeof e.message.content === "string" ? e.message.content : textOf(e.message.content);
							return `${i + 1}. ${text.replace(/\s+/g, " ").trim().slice(0, 100)}`;
						})
						.reverse();
					const picked = await ctx.ui.select("Rewind to before", options);
					if (!picked) return;
					await ctx.waitForIdle();
					// pi moves to the prompt's parent and puts the prompt in the editor
					await ctx.navigateTree(prompts[Number.parseInt(picked, 10) - 1].id);
					return;
				}

				if (cmd === "switch" && (rest.length === 1 || (rest.length === 2 && rest[0] === "-f"))) {
					const target = rest[rest.length - 1];
					const name = rest.length === 2 ? target : null;
					const commit = await sib(["rev-parse", target]);
					if (name) await sib(["rev-parse", "--ref", target]);

					// Already here: only start or stop moving the name
					if (commit === head) {
						await point(commit, name, `pi: switch to ${target}`);
						setFollow(name);
						return notify(name ? `following ${name}` : "detached");
					}

					const jsonl = await sib(["rev-jsonl", commit]);
					const items = jsonl.split("\n").filter(Boolean).map((l) => JSON.parse(l) as Item);
					await point(commit, name, `pi: switch to ${target}`);
					const m = ctx.model as any;
					const { msgs, skipped } = toMessages(items, m && { provider: m.provider, api: m.api, id: m.id });
					await ctx.newSession({
						parentSession: ctx.sessionManager.getSessionFile(),
						setup: async (sm) => {
							for (const msg of msgs) sm.appendMessage(msg);
							sm.appendCustomEntry(FOLLOW, { name });
						},
						withSession: async (nctx) => {
							nctx.ui.notify(
								`switched to ${target}${skipped ? ` (${skipped} unknown item(s) left out)` : ""}`,
								"info",
							);
						},
					});
					return;
				}
			} catch (e: any) {
				return notify(e.message, "error");
			}
			notify("usage: /sib [save <name> | switch [-f] <chain-ish> | rewind]", "error");
		},
	});
}
