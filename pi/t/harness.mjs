// Drives pi/sib.ts the way Pi does, against a throwaway Sib store.
import assert from "node:assert/strict";
import cp from "node:child_process";
import { syncBuiltinESMExports } from "node:module";
import { initTheme, SessionManager } from "@earendil-works/pi-coding-agent";
import { setKeybindings } from "@earendil-works/pi-tui";
import { KeybindingsManager } from "./node_modules/@earendil-works/pi-coding-agent/dist/core/keybindings.js";
import install from "./sib.ts";

export { assert };

const dir = process.env.SIB_DIR;
if (!dir) throw new Error("SIB_DIR must name a throwaway store");

initTheme("dark", false);
export const keys = KeybindingsManager.create(dir);
setKeybindings(keys);

export const sib = (...args) =>
	cp.execFileSync("sib", args, { encoding: "utf8", stdio: ["pipe", "pipe", "ignore"] }).trim();
export const chain = (traces) =>
	cp
		.execFileSync("sib", ["chain-jsonl"], {
			input: traces.map((t) => JSON.stringify(t)).join("\n") + "\n",
			encoding: "utf8",
		})
		.trim();
export const strip = (s) => s.replace(/\x1b\[[0-9;]*m/g, "");

sib("init");
// A chain written by sib ask: no pi: fields.
export const demo = chain([
	{ role: "user", content: "question" },
	{ type: "function_call", call_id: "foo", name: "some_tool", content: "{}" },
	{ type: "function_call_output", call_id: "foo", content: "output" },
	{ role: "assistant", content: "answer" },
]);
sib("save", "demo", demo);

// Every chain-jsonl and log the extension runs.
export const writes = [],
	logs = [];
const spawn = cp.spawn;
cp.spawn = (cmd, args, opts) => {
	if (args[0] === "chain-jsonl") writes.push(args);
	if (args[0] === "log") logs.push(args);
	return spawn(cmd, args, opts);
};
syncBuiltinESMExports();

export const session = () => globalThis[Symbol.for("sib.pi.session")];

const usage = {
	input: 0,
	output: 0,
	cacheRead: 0,
	cacheWrite: 0,
	totalTokens: 0,
	cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
};
const plain = { fg: (_, s) => s, bg: (_, s) => s, bold: (s) => s };

export const models = [{ provider: "x", id: "m", api: "xapi" }];
export const modelsSet = [];
export const errors = [];
export const statuses = [];

let ev, sm;
export const sessionManager = () => sm;
export const create = () => SessionManager.create(dir, dir);

export const ctx = {
	mode: "tui",
	hasUI: true,
	get sessionManager() {
		return sm;
	},
	waitForIdle: async () => {},
	modelRegistry: {
		find: (provider, id) => models.find((m) => m.provider === provider && m.id === id),
		getAvailable: () => models,
		getAll: () => models,
	},
	ui: {
		notify: (msg, kind) => {
			if (kind === "error") errors.push(msg);
		},
		setStatus: (key, text) => statuses.push([key, text]),
		input: async () => "saved",
		setEditorText(text) {
			this.editorText = text;
		},
		async editor(_, prefill) {
			return this.edited ?? prefill;
		},
		expanded: true,
		getToolsExpanded() {
			return this.expanded;
		},
		setToolsExpanded(v) {
			this.expanded = v;
		},
		custom: async () => {
			throw new Error("no view expected");
		},
	},
	async newSession(o) {
		await ev.session_shutdown({ reason: "new" }, ctx);
		start(create());
		await o.setup?.(sm);
		await o.withSession?.(ctx);
		return { cancelled: false };
	},
};

export function start(manager = create()) {
	sm = manager;
	ev = {};
	install({
		on: (name, f) => (ev[name] = f),
		registerCommand: (name, c) => (ev[name] = c.handler),
		setModel: async (m) => {
			modelsSet.push(m.id);
			return true;
		},
	});
	return sm;
}

// What Pi does at the end of a turn, then wait for the commit.
export async function turn() {
	ev.turn_end({}, ctx);
	await ev.session_shutdown({ reason: "reload" }, ctx);
}
export const quit = () => ev.session_shutdown({ reason: "quit" }, ctx);
export async function compact(summary, firstKept) {
	sm.appendCompaction(summary, firstKept, 1000);
	ev.session_compact({ reason: "manual" }, ctx);
	await ev.session_shutdown({ reason: "reload" }, ctx);
}

export function head() {
	const { anchors } = session();
	const e = sm.getBranch().findLast((e) => anchors.has(e.id));
	return e && anchors.get(e.id);
}

export const user = (content) => sm.appendMessage({ role: "user", content, timestamp: 1 });
export const assistant = (
	content,
	{ provider = "x", model = "m", api = "xapi", stopReason = "stop" } = {},
) =>
	sm.appendMessage({
		role: "assistant",
		content: typeof content === "string" ? [{ type: "text", text: content }] : content,
		api,
		provider,
		model,
		timestamp: 1,
		stopReason,
		usage,
	});
export const toolResult = (toolCallId, toolName, text, isError = false) =>
	sm.appendMessage({
		role: "toolResult",
		toolCallId,
		toolName,
		content: [{ type: "text", text }],
		isError,
		timestamp: 1,
	});

// Open /sib, press keys, and return every frame and the pick.
export async function browse(
	args = "",
	pressed = [],
	{ theme = plain, rows = 40, expectError = false } = {},
) {
	const frames = [];
	let pick;
	ctx.ui.custom = async (factory) => {
		const view = factory(
			{ terminal: { rows }, requestRender() {} },
			theme,
			keys,
			(x) => (pick = x),
		);
		frames.push(view.render(120));
		for (const k of pressed) {
			view.handleInput(k);
			frames.push(view.render(120));
		}
		return pick;
	};
	const n = errors.length;
	await ev.sib(args, ctx);
	if (errors.length > n && !expectError) throw new Error(errors.at(-1));
	return { frames: frames.map((f) => f.map(strip)), raw: frames, pick };
}

// Press Enter on the initially selected node of a range.
export const checkout = (rev) => browse(rev, ["\r"]);
