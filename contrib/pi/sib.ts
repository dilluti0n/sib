// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only
//
// pi as a sib frontend. Every turn commits what the model saw on the
// current branch into the sib store and moves HEAD there, like sib ask.
// Browse with the sib CLI (sib log). Install:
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

export default function (pi: ExtensionAPI) {
	// The last chain written, item by item. Turns and /tree branches
	// mostly share a prefix with it, and chaining is slow (a few
	// processes per key), so only the rest is chained.
	let cache: { items: string[]; commits: string[] } = { items: [], commits: [] };
	let queue: Promise<void> = Promise.resolve();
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

	// HEAD moves only when a turn adds to the chain; moving around the
	// tree (/tree) or opening the session does not drag it back
	function save(ctx: ExtensionContext, turn = true) {
		const sm = ctx.sessionManager;
		const leaf = sm.getLeafId();
		if (!leaf || !sm.getSessionFile()) return; // --no-session
		const items = branchItems(sm.getEntries(), leaf);
		if (items.length === 0) return;
		const user = items.map((i) => JSON.parse(i) as Item).findLast((i) => i.role === "user");
		const title = (user?.content ?? "").replace(/\s+/g, " ").trim().slice(0, 72);

		run(ctx, async () => {
			const commit = await chain(items);
			if (turn) await sib(["update-ref", "-m", `pi: ${title}`, "--no-deref", "HEAD", commit]);
		});
	}

	pi.on("turn_end", (_e, ctx) => save(ctx));
	pi.on("agent_settled", (_e, ctx) => save(ctx));
	pi.on("session_tree", (_e, ctx) => save(ctx, false));

	pi.on("session_start", async (_e, ctx) => {
		save(ctx, false);
	});

	pi.on("session_shutdown", async () => {
		await queue;
	});
}
