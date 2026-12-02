// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only
//
// pi as a sib frontend. Every turn commits what the model saw on the
// current branch into the sib store and moves HEAD there, like sib ask;
// nothing is named until you ask:
//
//   /sib                      show the current chain
//   /sib save <name>          name it; this session then moves <name>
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
export function toItems(m: any): Item[] {
	switch (m.role) {
		case "user":
			return [{ type: "message", role: "user", content: textOf(m.content) }];
		case "toolResult":
			return [{ type: "function_call_output", call_id: m.toolCallId, content: textOf(m.content) }];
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
				items.push(it);
			}
			return items;
		}
		default:
			// system: pi replays its prompt each request; not part of a chain
			return [];
	}
}

export function branchItems(entries: any[], leafId: string): string[] {
	const { messages } = buildSessionContext(entries, leafId);
	return convertToLlm(messages)
		.flatMap((m) => toItems(m))
		.map((it) => JSON.stringify(it));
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

	function run(ctx: ExtensionContext, job: () => Promise<void>): Promise<void> {
		queue = queue.then(job).catch((e) => {
			if (warned) return;
			warned = true;
			ctx.ui.notify(`sib: ${e.message}`, "error");
		});
		return queue;
	}

	// HEAD and a followed name move only when a turn adds to the chain;
	// moving around the tree (/tree) or opening the session does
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

	pi.on("session_start", async (_e, ctx) => {
		for (const x of ctx.sessionManager.getEntries() as any[])
			if (x.type === "custom" && x.customType === FOLLOW) follow = x.data?.name ?? null;
		save(ctx, false);
	});

	pi.on("session_shutdown", async () => {
		await queue;
	});

	pi.registerCommand("sib", {
		description: "sib: save",
		getArgumentCompletions: (prefix) => {
			const p = prefix.replace(/\s+/g, " ").trimStart();
			const items = [
				{ value: "save ", label: "save", description: "<name>: name this chain; this session moves it" },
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
			} catch (e: any) {
				return notify(e.message, "error");
			}
			notify("usage: /sib [save <name>]", "error");
		},
	});
}
