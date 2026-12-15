import { SessionManager } from "@earendil-works/pi-coding-agent";
import {
	assert,
	assistant,
	checkout,
	compact,
	demo,
	head,
	quit,
	session,
	sessionManager,
	sib,
	start,
	statuses,
	turn,
	user,
	writes,
} from "./harness.mjs";

start();

// Each entry maps to its own commit.
const q1 = user("q1");
assistant("a1");
await turn();
const h1 = head();
assert.deepEqual(statuses.slice(-2), [
	["sib", "syncing..."],
	["sib", `* ${h1.slice(0, 7)}`],
]);
assert.equal(session().anchors.get(q1), sib("rev-parse", h1 + "^"));
user("q2");
assistant("a2");
await turn();
const h2 = head();
assert.equal(sib("rev-parse", h2 + "~2"), h1);

// Branching in Pi continues from the entry it branches at.
sessionManager().branch(q1);
assistant("alt");
await turn();
assert.equal(sib("rev-parse", head() + "^"), session().anchors.get(q1));
assert(session().tips.has(h2) && session().tips.has(head()) && !session().tips.has(h1));

// Like sib ask, a failed run keeps the prompt but not the error. Pi resends
// the prompt on a new branch, which lands on the same commit.
const before = head(),
	fork = sessionManager().getLeafId();
user("q3");
assistant([], { stopReason: "error" });
await turn();
const prompt = head();
assert.equal(sib("rev-parse", prompt + "^"), before);
sessionManager().branch(fork);
user("q3");
assistant("a3");
await turn();
assert.equal(sib("rev-parse", head() + "^"), prompt);
assert(!session().tips.has(prompt));

// Checkout commits nothing, keeps the tips and anchors every loaded entry.
const tips = new Set(session().tips);
await checkout("demo");
assert.equal(head(), demo);
for (const tip of tips) assert(session().tips.has(tip));
const m = writes.length;
await turn();
assert.equal(writes.length, m);

// Branching inside a loaded chain continues from its original commit.
const second = sessionManager()
	.getBranch()
	.filter((e) => e.type === "message")[1].id;
sessionManager().branch(second);
user("fork");
assistant("f");
await turn();
assert.equal(sib("rev-parse", head() + "~2"), sib("rev-parse", "demo~2"));

// Leaving the Pi session drops its anchors but not the tips.
const tip = head();
await quit();
assert.equal(session().anchors.size, 0);
assert(session().tips.has(tip));

// Loading a chain drops the tips it passes through.
start();
user("x1");
assistant("y1");
await turn();
const mid = head();
user("x2");
assistant("y2");
await turn();
const end = head();
await checkout(mid);
assert(session().tips.has(mid) && session().tips.has(end));
await checkout(end);
assert(!session().tips.has(mid) && session().tips.has(end));

// So does committing, even from the root of a Pi session Sib has no anchors for.
const file = sessionManager().getSessionFile();
await quit();
start(SessionManager.open(file));
user("x3");
await turn();
assert(!session().tips.has(end));
assert.equal(sib("rev-parse", head() + "^"), end);

// Compaction moves * to a new chain: the summary as the model sees it, then
// the kept messages. The original stays as an unsaved tip.
start();
user("c1");
assistant("d1");
const kept = user("c2");
assistant("d2");
await turn();
const original = head();
await compact("SUMMARY", kept);
// * moves at /compact, before the next turn.
const compaction = sessionManager().getLeafId();
assert.equal(session().anchors.get(compaction), head());
assert.equal(sib("rev-list", head()).split("\n").length, 3);
user("c3");
await turn();
const compacted = sib("rev-jsonl", head())
	.split("\n")
	.map((line) => JSON.parse(line));
assert.equal(compacted.length, 4);
assert.match(compacted[0].content, /<summary>\nSUMMARY\n<\/summary>/);
assert.deepEqual(
	compacted.slice(1).map((t) => t.content),
	["c2", "d2", "c3"],
);
assert.equal(session().anchors.get(compaction), sib("rev-parse", head() + "^"));
assert(session().tips.has(original) && session().tips.has(head()));
// Before the compaction, Pi's branch still continues the original.
sessionManager().branch(kept);
assistant("alt");
await turn();
assert.equal(sib("rev-parse", head() + "^"), sib("rev-parse", original + "^"));
