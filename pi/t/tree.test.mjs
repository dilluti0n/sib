import {
	assert,
	assistant,
	browse,
	chain,
	checkout,
	ctx,
	errors,
	head,
	logs,
	session,
	sessionManager,
	sib,
	start,
	strip,
	toolResult,
	turn,
	user,
} from "./harness.mjs";
import { theme } from "./node_modules/@earendil-works/pi-coding-agent/dist/modes/interactive/theme/theme.js";

const [UP, TAB, ENTER, ESC, BS] = ["\x1b[A", "\t", "\r", "\x1b", "\x7f"];
const [REFS, USER, SAVE] = ["\x0c", "\x15", "L"];
const body = (frame) => frame.slice(1, -2).join("\n");

start();
// Nothing committed yet: the whole graph.
let { frames } = await browse();
assert.match(frames[0][0], /\[all\]/);

const q1 = user("q1");
assistant(
	[
		{ type: "text", text: "a1" },
		{ type: "toolCall", id: "c", name: "bash", arguments: {} },
	],
	{ stopReason: "toolUse" },
);
toolResult("c", "bash", "out");
assistant("a2");
await turn();
sessionManager().branch(q1);
assistant("alt");
user("q2");
assistant("a3");
await turn();

// Opens on the graph of the active chain, drawn like git log --oneline --decorate.
({ frames } = await browse());
assert.match(frames[0][0], /\[focused \(\*\)\]/);
assert.match(
	body(frames[0]),
	/^ {2}• \w{7} \[user\] q1\n {2}├─ • \w{7} \[assistant\] alt\n {2}│ {2}• \w{7} \[user\] q2\n› │ {2}• \w{7} \(\*\) \[assistant\] a3\n {2}└─ \w{7} \[assistant\] a1\n {5}\w{7} \[function_call\] bash\(\{\}\)\n {5}\w{7} \[function_call_output\] out\n {5}\w{7} \(\?\) \[assistant\] a2$/,
);
assert(!body(frames[0]).includes("demo"));

// Filters and search survive Tab.
({ frames } = await browse("", [REFS, TAB, TAB, REFS]));
assert.match(frames[1][0], /\[focused \(\*\)\] Tab:all \[refs\]/);
assert.match(frames[2][0], /\[all\] Tab:focus \[refs\]/);
assert(body(frames[2]).includes("(demo)") && !body(frames[2]).includes("[user]"));
assert.match(frames[3][0], /\[focused \(\*\)\] Tab:all \[refs\]/);
assert(!frames[4][0].includes("[refs]"));
({ frames } = await browse("", [USER, TAB]));
assert.match(frames[2][0], /\[all\] Tab:focus \[user\]/);
assert(!body(frames[2]).includes("[assistant]"));
({ frames } = await browse("", ["q", "2", TAB, BS, ESC]));
assert.match(frames[3][0], /\/q2$/);
assert.equal(
	body(frames[3])
		.split("\n")
		.filter((l) => l.includes("[user]")).length,
	1,
);
assert.match(frames[4][0], /\/q$/);
assert.match(frames[5][0], /\/$/);

// Tab on a node focuses its graph; the title names its refs or its hash.
({ frames } = await browse("", [TAB, ..."answer", TAB]));
assert.match(frames.at(-1)[0], /\[focused \(demo\)\]/);

// Shift+L saves a node through sib save.
await browse("", [UP, UP, UP, SAVE]);
assert.equal(sib("rev-parse", "saved"), session().anchors.get(q1));
assert.match(sib("git", "reflog", "refs/conv/saved", "-1", "--format=%gs"), /save: saved/);

// A saved tip shows its name instead of ?.
sib(
	"save",
	"named",
	[...session().tips].find((h) => h !== head()),
);
({ frames } = await browse("", [REFS]));
assert(body(frames[1]).includes("(named)") && !body(frames[1]).includes("(?)"));

// Enter loads a node; a user message goes to the editor, like Pi's /tree.
const q2 = sib("rev-parse", head() + "^");
let { pick } = await browse("", [UP, ENTER]);
assert.deepEqual(pick, { action: "load", hash: q2 });
assert.equal(head(), sib("rev-parse", q2 + "^"));
assert.equal(ctx.ui.editorText, "q2");

// A range opens on its tip.
({ frames, pick } = await browse("demo", [ENTER]));
assert.match(frames[0][0], /\[range\]/);
assert.equal(pick.hash, sib("rev-parse", "demo"));
// The parent q2 was loaded onto has a child, so it is no longer a tip.
({ frames } = await browse("", [TAB]));
assert.match(body(frames[1]), /\w{7} \[assistant\] alt/);
assert(!session().tips.has(sib("rev-parse", q2 + "^")));

// Colors of the real theme.
const { raw } = await browse("", [], { theme });
const line = raw[0].find((l) => l.includes("[user]"));
assert(line.includes(theme.fg("warning", strip(line).match(/[0-9a-f]{7}/)[0])));
assert(line.includes(theme.fg("accent", "[user]")));

assert.deepEqual(errors, []);

// Pi's Ctrl+O state hides tool calls, results and reasoning; Ctrl+O passes through.
ctx.ui.expanded = false;
({ frames } = await browse());
assert(
	!/\[function_call|\[reasoning/.test(body(frames[0])) && body(frames[0]).includes("[assistant]"),
);
({ frames } = await browse("", ["\x0f"]));
assert.equal(ctx.ui.expanded, true);
assert(body(frames[1]).includes("[function_call]"));

// Ctrl+E edits a message of the current chain and rebuilds the chain above it.
const EDIT = "\x05";
const asked = chain([
	{ role: "user", content: "first" },
	{ role: "assistant", content: "ok" },
	{ role: "user", content: "again" },
	{ role: "assistant", content: "done" },
]);
const contents = (tip) =>
	sib("rev-jsonl", tip)
		.split("\n")
		.map((l) => JSON.parse(l).content);
await checkout(asked);
for (const [at, text] of [
	["~2", "fixed"],
	["~3", "first!"],
]) {
	ctx.ui.edited = text;
	await browse(sib("rev-parse", asked + at), [EDIT]);
}
assert.deepEqual(contents(head()), ["first!", "fixed", "again", "done"]);
assert(session().tips.has(asked) && session().tips.has(head()));
// Only text messages of the current chain.
await browse(sib("rev-parse", "demo"), [EDIT], { expectError: true });
assert.match(errors.at(-1), /Only the current chain/);
await checkout("demo");
await browse(sib("rev-parse", "demo^"), [EDIT], { expectError: true });
assert.match(errors.at(-1), /Only text messages/);

// The graph is read once; later opens read only the chains below new tips.
await browse();
let n = logs.length;
await browse();
assert.equal(logs.length, n);
user("more");
await turn();
({ frames } = await browse("", [TAB]));
assert.equal(logs.length, n + 1);
assert.deepEqual(logs.at(-1), ["log", "--jsonl", "--oneline", "--", "--stdin"]);
assert(body(frames[1]).includes("(*) [user] more"));
// Refs are read every time: a deleted name needs no read.
n = logs.length;
assert(body(frames[1]).includes("(named)"));
sib("save", "-d", "named");
({ frames } = await browse("", [TAB]));
assert.equal(logs.length, n);
assert(!body(frames[1]).includes("(named)") && body(frames[1]).includes("(?)"));
